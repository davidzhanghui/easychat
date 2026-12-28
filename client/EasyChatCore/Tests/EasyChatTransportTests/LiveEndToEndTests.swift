import CryptoKit
import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import EasyChatTransport
import Foundation
import XCTest

/// 针对真实线上 VPS（TLS 1.3 + Certificate Pinning + 真实 Cloudflare R2 `easychat` 桶）的全功能端到端测试。
/// 设置 `EASYCHAT_LIVE_URL=https://<host>:8088` 和 `EASYCHAT_TLS_PIN_SHA256=<64-hex>` 触发；未设置时自动跳过。
final class LiveEndToEndTests: XCTestCase {
    func testFullFeatureLiveAgainstVPS() async throws {
        guard let liveURL = ProcessInfo.processInfo.environment["EASYCHAT_LIVE_URL"], !liveURL.isEmpty else {
            throw XCTSkip("EASYCHAT_LIVE_URL not set; skipping live VPS integration test")
        }
        let tlsPin = ProcessInfo.processInfo.environment["EASYCHAT_TLS_PIN_SHA256"]

        // 0. 若传入了 TLS Pin，验证「错误 Pin 必须拒绝握手」
        if let tlsPin, !tlsPin.isEmpty {
            let badClient = URLSessionRelayClient(baseURLString: liveURL, pinnedCertSHA256: String(repeating: "0", count: 64))
            let badHealth = await badClient.checkHealth()
            XCTAssertFalse(badHealth.isReachable, "wrong TLS certificate pin MUST reject connection")
        }

        // 1. 生成两台独立设备身份并完成 Ed25519 Challenge-Response 鉴权（HTTPS + Pinning）
        let aliceID = IdentityKeyGenerator.generateIdentity(displayName: "DeviceA-macOS")
        let bobID = IdentityKeyGenerator.generateIdentity(displayName: "DeviceB-iOS")
        let aliceClient = URLSessionRelayClient(baseURLString: liveURL, pinnedCertSHA256: tlsPin)
        let bobClient = URLSessionRelayClient(baseURLString: liveURL, pinnedCertSHA256: tlsPin)
        await aliceClient.configure(baseURLString: liveURL, identity: aliceID, pinnedCertSHA256: tlsPin)
        await bobClient.configure(baseURLString: liveURL, identity: bobID, pinnedCertSHA256: tlsPin)

        let health = await aliceClient.checkHealth()
        XCTAssertTrue(health.isReachable, "VPS /healthz must be reachable via pinned HTTPS")
        XCTAssertEqual(health.r2Bucket, "easychat")
        XCTAssertEqual(health.maxTTLSeconds, 172_800)

        // 2. 单方输码自动完成双向配对（仅 Bob 领取 Alice 连接码 → 自动回发加密 .pairHandshake → Alice 自动添加 Bob）
        let tokenForAlice = IdentityKeyGenerator.generateDeliveryToken()
        _ = try await aliceClient.registerDeliveryToken(tokenForAlice)
        let alicePayload = PairingPayload(
            mailboxID: aliceID.identity.mailboxID,
            displayName: aliceID.identity.displayName,
            ed25519PublicKey: aliceID.identity.identityPublicKey,
            keyAgreementPublicKey: aliceID.keyAgreementPublicKey,
            deliveryToken: tokenForAlice
        )
        let pairResp = try await aliceClient.createPairCode(payload: alicePayload)
        let claimedAlice = try await bobClient.claimPairCode(pairResp.code)
        XCTAssertEqual(claimedAlice.mailboxID, aliceID.identity.mailboxID)
        do {
            _ = try await bobClient.claimPairCode(pairResp.code)
            XCTFail("second pair claim must fail")
        } catch {
            // expected 404
        }

        // Bob 自动注册自己的投递令牌并通过加密 .pairHandshake 回传名片给 Alice
        let tokenAtoB = IdentityKeyGenerator.generateDeliveryToken()
        _ = try await bobClient.registerDeliveryToken(tokenAtoB)
        let handshakeCipher = try PairHandshakeCipher.seal(
            senderSecrets: bobID,
            recipientMailboxID: claimedAlice.mailboxID,
            recipientKeyAgreementPublicKey: claimedAlice.keyAgreementPublicKey,
            senderDeliveryToken: tokenAtoB
        )
        let hsMsgID = "live-pair-hs-\(UUID().uuidString)"
        _ = try await bobClient.sendEnvelope(
            RelayEnvelope(
                msgID: hsMsgID,
                recipientMailboxID: claimedAlice.mailboxID,
                senderMailboxID: bobID.identity.mailboxID,
                messageType: .pairHandshake,
                ciphertext: handshakeCipher
            ),
            deliveryToken: claimedAlice.deliveryToken
        )

        // Alice 无需再输连接码，拉取并解密验签后自动获取 Bob 联系方式与投递令牌
        let alicePulledHS = try await aliceClient.pullSince(afterSeq: 0, limit: 50)
        guard let hsEnv = alicePulledHS.first(where: { $0.msgID == hsMsgID }) else {
            return XCTFail("expected auto-mutual pairHandshake envelope for Alice")
        }
        XCTAssertEqual(hsEnv.messageType, .pairHandshake)
        let autoAddedBob = try PairHandshakeCipher.open(
            ciphertext: hsEnv.ciphertext,
            expectedSenderMailboxID: hsEnv.senderMailboxID,
            recipientSecrets: aliceID
        )
        XCTAssertEqual(autoAddedBob.mailboxID, bobID.identity.mailboxID)
        XCTAssertEqual(autoAddedBob.deliveryToken, tokenAtoB)
        try await aliceClient.ackAndDestroy(inboxSeq: hsEnv.inboxSeq, msgID: hsEnv.msgID)

        // 3. 验证官方 LibSignalClient (macOS Rust FFI) PQXDH + Double Ratchet 全链路
        let aliceCrypto: SignalSessionEngine
        let bobCrypto: SignalSessionEngine
        #if canImport(LibSignalClient)
        XCTAssertTrue(LibSignalSessionAdapter.isOfficialLibSignalLinked)
        let aLib = try LibSignalSessionAdapter(localMailboxID: aliceID.identity.mailboxID)
        let bLib = try LibSignalSessionAdapter(localMailboxID: bobID.identity.mailboxID)
        let bBundle = try await bLib.generatePublishedBundle()
        try await aLib.establishSession(with: bBundle)
        aliceCrypto = aLib
        bobCrypto = bLib
        #else
        let aDr = DoubleRatchetSessionEngine()
        let bDr = DoubleRatchetSessionEngine()
        try await aDr.installSession(
            peerMailboxID: bobID.identity.mailboxID,
            localMailboxID: aliceID.identity.mailboxID,
            localKeyAgreementPrivateKey: aliceID.keyAgreementPrivateKey,
            remoteKeyAgreementPublicKey: bobID.keyAgreementPublicKey
        )
        try await bDr.installSession(
            peerMailboxID: aliceID.identity.mailboxID,
            localMailboxID: bobID.identity.mailboxID,
            localKeyAgreementPrivateKey: bobID.keyAgreementPrivateKey,
            remoteKeyAgreementPublicKey: aliceID.keyAgreementPublicKey
        )
        aliceCrypto = aDr
        bobCrypto = bDr
        #endif

        // 4. 离线文本消息 + 未授权 Token 403 + 幂等重发 + 补拉 + 先落盘再 ACK
        let badMsg = RelayEnvelope(
            msgID: "unauth-\(UUID().uuidString)",
            recipientMailboxID: bobID.identity.mailboxID,
            senderMailboxID: aliceID.identity.mailboxID,
            messageType: .signal,
            ciphertext: Data("spam".utf8)
        )
        do {
            _ = try await aliceClient.sendEnvelope(badMsg, deliveryToken: "invalid-token-000000")
            XCTFail("unauthorized delivery token must be rejected")
        } catch {
            // expected 403
        }

        let msgID1 = "live-text-\(UUID().uuidString)"
        let text1 = Data("你好，这是一条通过 TLS 1.3 + Pinning + 官方 libsignal 发往线上 VPS 的真实消息！".utf8)
        let c1 = try await aliceCrypto.encrypt(plaintext: text1, for: bobID.identity.mailboxID)
        let env1 = RelayEnvelope(
            msgID: msgID1,
            recipientMailboxID: bobID.identity.mailboxID,
            senderMailboxID: aliceID.identity.mailboxID,
            messageType: c1.type,
            ciphertext: c1.body
        )
        let ack1 = try await aliceClient.sendEnvelope(env1, deliveryToken: tokenAtoB)
        XCTAssertFalse(ack1.duplicate)
        let ack1Dup = try await aliceClient.sendEnvelope(env1, deliveryToken: tokenAtoB)
        XCTAssertTrue(ack1Dup.duplicate)
        XCTAssertEqual(ack1.inboxSeq, ack1Dup.inboxSeq)

        let pulled = try await bobClient.pullSince(afterSeq: 0, limit: 50)
        guard let received = pulled.first(where: { $0.msgID == msgID1 }) else {
            return XCTFail("expected pulled envelope \(msgID1)")
        }
        let decryptedText = try await bobCrypto.decrypt(
            ciphertext: SignalCiphertext(type: received.messageType, body: received.ciphertext),
            from: aliceID.identity.mailboxID
        )
        XCTAssertEqual(decryptedText, text1)
        try await bobClient.ackAndDestroy(inboxSeq: received.inboxSeq, msgID: received.msgID)

        // 5. 自动生成真实示例文件：PNG / WAV / MP4(12MB 跨 2 片) / PDF / MD，真实直传 Cloudflare R2 `easychat` 桶
        let sampleFiles: [(name: String, kind: MediaKind, data: Data, expectedParts: Int)] = [
            ("sample.png", .image, Self.makeSamplePNG(), 1),
            ("sample.wav", .audio, Self.makeSampleWAV(), 1),
            ("sample-10mb.mp4", .video, Self.makeSampleMP4(sizeBytes: 10 * 1024 * 1024), 1),
            ("sample-12mb.mp4", .video, Self.makeSampleMP4(sizeBytes: 12 * 1024 * 1024), 2),
            ("sample.pdf", .document, Self.makeSamplePDF(), 1),
            ("sample.md", .document, Data("# EasyChat 轻聊真实 R2 测试\n\n端到端 10MB 分片加密校验。\n".utf8), 1),
        ]

        let tmpVaultDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-live-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpVaultDir) }
        let bobVault = try EncryptedVaultStore(
            baseDirectory: tmpVaultDir,
            masterKeyProvider: InMemoryMasterKeyProvider()
        )
        try await bobVault.saveIdentity(bobID)
        try await bobVault.upsertContact(ContactRecord(
            mailboxID: aliceID.identity.mailboxID,
            displayName: "DeviceA-macOS",
            ed25519PublicKey: aliceID.identity.identityPublicKey,
            keyAgreementPublicKey: aliceID.keyAgreementPublicKey,
            deliveryToken: tokenAtoB
        ))

        let cipher = ChunkedFileCipher()
        for sample in sampleFiles {
            let initResp = try await aliceClient.initMediaUpload(kind: sample.kind, sizeBytes: Int64(sample.data.count))
            XCTAssertEqual(initResp.part_count, sample.expectedParts, "unexpected part count for \(sample.name)")

            let fileKey = ChunkedFileCipher.generateFileKey()
            let chunks = try cipher.encrypt(data: sample.data, fileKey: fileKey, blobID: initResp.blob_id)
            let streamData = cipher.encodeStream(chunks)
            let isRealR2 = !initResp.part_urls.first!.url.contains("mock-r2.local")

            let restored: Data
            if isRealR2 {
                // 使用 sliceEncodedStream 无损切分上传至 Cloudflare R2（非末片严格 >= 5MB 满足 S3/R2 规范）
                let sortedParts = initResp.part_urls.sorted { $0.part_number < $1.part_number }
                let slices = cipher.sliceEncodedStream(streamData, partCount: sortedParts.count)
                XCTAssertEqual(slices.count, sortedParts.count)
                var completedParts: [MediaCompletedPart] = []
                for (part, slice) in zip(sortedParts, slices) {
                    let done = try await aliceClient.uploadEncryptedPart(
                        urlString: part.url,
                        data: slice,
                        partNumber: part.part_number
                    )
                    completedParts.append(done)
                }
                let completeResp = try await aliceClient.completeMediaUpload(
                    blobID: initResp.blob_id,
                    uploadID: initResp.upload_id,
                    parts: completedParts
                )
                let claimToken = try XCTUnwrap(completeResp.claim_token)

                // 通过端到端加密通道发送完整 WireAttachmentPayload 清单（含 fileKey 与 SHA-256）
                let attMsgID = "live-att-\(sample.name)-\(UUID().uuidString)"
                let expectedHashForWire = Data(SHA256.hash(data: sample.data))
                let wire = WireAttachmentPayload(
                    blobID: initResp.blob_id,
                    kind: sample.kind,
                    fileName: sample.name,
                    mimeType: "application/octet-stream",
                    sizeBytes: Int64(sample.data.count),
                    fileKey: fileKey,
                    fileSHA256: expectedHashForWire,
                    chunkSize: initResp.chunk_size
                )
                let manifestData = try JSONEncoder().encode(wire)
                let encManifest = try await aliceCrypto.encrypt(plaintext: manifestData, for: bobID.identity.mailboxID)
                _ = try await aliceClient.sendEnvelope(RelayEnvelope(
                    msgID: attMsgID,
                    recipientMailboxID: bobID.identity.mailboxID,
                    senderMailboxID: aliceID.identity.mailboxID,
                    messageType: encManifest.type,
                    ciphertext: encManifest.body,
                    attachmentKey: completeResp.object_key,
                    attachmentClaimToken: claimToken
                ), deliveryToken: tokenAtoB)

                // Bob 拉取并解密 WireAttachmentPayload，再从 Cloudflare R2 真实下载密文、解密还原并校验 SHA-256
                let attEnvs = try await bobClient.pullSince(afterSeq: 0, limit: 50)
                guard let attEnv = attEnvs.first(where: { $0.msgID == attMsgID }) else {
                    return XCTFail("missing attachment envelope \(sample.name)")
                }
                let decryptedManifest = try await bobCrypto.decrypt(
                    ciphertext: SignalCiphertext(type: attEnv.messageType, body: attEnv.ciphertext),
                    from: aliceID.identity.mailboxID
                )
                let rxWire = try JSONDecoder().decode(WireAttachmentPayload.self, from: decryptedManifest)
                XCTAssertEqual(rxWire.blobID, initResp.blob_id)
                XCTAssertEqual(rxWire.fileName, sample.name)

                let dlURL = try await bobClient.presignDownload(blobID: rxWire.blobID)
                let downloadedStream = try await bobClient.downloadEncryptedObject(from: dlURL)
                XCTAssertNotEqual(downloadedStream, sample.data, "R2 stored bytes must be encrypted")
                let rxCipher = ChunkedFileCipher(chunkSize: Int(rxWire.chunkSize))
                let decodedChunks = try rxCipher.decodeStream(downloadedStream)
                restored = try rxCipher.decrypt(chunks: decodedChunks, fileKey: rxWire.fileKey, blobID: rxWire.blobID)
                XCTAssertEqual(Data(SHA256.hash(data: restored)), rxWire.fileSHA256)

                // 签收销毁，同时触发 VPS 删除 R2 对象
                try await bobClient.ackAndDestroy(inboxSeq: attEnv.inboxSeq, msgID: attEnv.msgID)
                do {
                    _ = try await bobClient.presignDownload(blobID: rxWire.blobID)
                    XCTFail("R2 attachment lease must be destroyed after ClientAck")
                } catch {
                    // expected 404
                }
            } else {
                let decodedChunks = try cipher.decodeStream(streamData)
                restored = try cipher.decrypt(chunks: decodedChunks, fileKey: fileKey, blobID: initResp.blob_id)
            }

            let expectedHash = Data(SHA256.hash(data: sample.data))
            XCTAssertEqual(Data(SHA256.hash(data: restored)), expectedHash, "SHA-256 mismatch for \(sample.name)")

            let relPath = try await bobVault.writeEncryptedAttachment(blobID: initResp.blob_id, data: restored)
            let rawDisk = try Data(contentsOf: tmpVaultDir.appendingPathComponent("attachments/\(relPath)"))
            XCTAssertNotEqual(rawDisk, sample.data, "disk blob must be encrypted")

            let rec = AttachmentRecord(
                blobID: initResp.blob_id,
                kind: sample.kind,
                fileName: sample.name,
                mimeType: "application/octet-stream",
                sizeBytes: Int64(sample.data.count),
                localRelativePath: relPath
            )
            let content: MessageContent
            switch sample.kind {
            case .image: content = .image(rec)
            case .audio: content = .voice(rec)
            case .video: content = .video(rec)
            case .document: content = .document(rec)
            }
            try await bobVault.appendChatMessage(ChatMessage(
                msgID: "file-\(sample.name)",
                conversationID: aliceID.identity.mailboxID,
                isOutgoing: false,
                content: content,
                state: .delivered
            ))
        }

        // 6. 验证线上配额硬限制：201 MiB 视频与 51 MiB 文档必须被拒绝
        do {
            _ = try await aliceClient.initMediaUpload(kind: .video, sizeBytes: 201 * 1024 * 1024)
            XCTFail("201 MiB video must be rejected")
        } catch {
            // expected
        }
        do {
            _ = try await aliceClient.initMediaUpload(kind: .document, sizeBytes: 51 * 1024 * 1024)
            XCTFail("51 MiB document must be rejected")
        } catch {
            // expected
        }

        // 7. 验证签收即销毁：VPS 待投递密文归零
        let healthAfter = await aliceClient.checkHealth()
        XCTAssertEqual(healthAfter.pendingEnvelopes, 0, "server must retain 0 envelopes after ClientAck")

        // 8. 验证本地 .ecbk 加密备份导出与导入恢复
        guard let backupPayload = await bobVault.exportBackupPayload() else {
            return XCTFail("expected backup payload")
        }
        let sealedBackup = try EncryptedBackupArchive.seal(backupPayload, passphrase: "easychat-live-test-pass")
        let openedBackup = try EncryptedBackupArchive.open(sealedBackup, passphrase: "easychat-live-test-pass")
        XCTAssertEqual(openedBackup.messages.count, sampleFiles.count)
    }

    private static func makeSamplePNG() -> Data {
        let b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        return Data(base64Encoded: b64) ?? Data([0x89, 0x50, 0x4E, 0x47])
    }

    private static func makeSampleWAV() -> Data {
        var d = Data()
        d.append(contentsOf: "RIFF".utf8)
        let sampleCount: UInt32 = 8000
        let dataSize = sampleCount * 2
        var chunkSize = UInt32(36 + dataSize).littleEndian
        d.append(Data(bytes: &chunkSize, count: 4))
        d.append(contentsOf: "WAVEfmt ".utf8)
        var fmtSize: UInt32 = UInt32(16).littleEndian
        var audioFmt: UInt16 = UInt16(1).littleEndian
        var channels: UInt16 = UInt16(1).littleEndian
        var sampleRate: UInt32 = UInt32(16000).littleEndian
        var byteRate: UInt32 = UInt32(32000).littleEndian
        var blockAlign: UInt16 = UInt16(2).littleEndian
        var bitsPerSample: UInt16 = UInt16(16).littleEndian
        d.append(Data(bytes: &fmtSize, count: 4))
        d.append(Data(bytes: &audioFmt, count: 2))
        d.append(Data(bytes: &channels, count: 2))
        d.append(Data(bytes: &sampleRate, count: 4))
        d.append(Data(bytes: &byteRate, count: 4))
        d.append(Data(bytes: &blockAlign, count: 2))
        d.append(Data(bytes: &bitsPerSample, count: 2))
        d.append(contentsOf: "data".utf8)
        var ds = dataSize.littleEndian
        d.append(Data(bytes: &ds, count: 4))
        d.append(Data(count: Int(dataSize)))
        return d
    }

    private static func makeSampleMP4(sizeBytes: Int) -> Data {
        var d = Data([0x00, 0x00, 0x00, 0x18])
        d.append(contentsOf: "ftypmp42".utf8)
        d.append(Data([0x00, 0x00, 0x00, 0x00]))
        d.append(contentsOf: "mp42isom".utf8)
        if sizeBytes > d.count {
            d.append(Data(repeating: 0x42, count: sizeBytes - d.count))
        }
        return d
    }

    private static func makeSamplePDF() -> Data {
        let content = "%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n2 0 obj << /Type /Pages /Count 0 /Kids [] >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n"
        return Data(content.utf8)
    }
}
