import EasyChatDomain
import EasyChatStorage
import SwiftUI
import UniformTypeIdentifiers

/// Stitch「记录导出与迁移」视图（局域网近场换机 + `.ecbk` 口令加密备份包导入/导出）。
public struct BackupMigrationView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @State private var passphrase: String = ""
    @State private var exportURL: URL?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var pendingImport: URL?
    @State private var confirmRestore = false
    @State private var feedbackText: String?

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    LocalStatusPill("不经云端 · 全程端到端加密迁移")

                    // 局域网近场换机迁移
                    VStack(alignment: .leading, spacing: 12) {
                        Label("局域网近场换机迁移", systemImage: "wifi")
                            .font(.headline)
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("新旧设备连接同一 Wi-Fi，输入配对码即可点对点加密传输，全程不经过中转服务器。")
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("本机迁出配对码")
                                    .font(.caption2)
                                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                Text(store.localMigrationCode)
                                    .font(.title3.weight(.bold).monospaced())
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                            }
                            Spacer()
                            Button("换一码") { store.refreshMigrationCode() }
                                .font(.caption)
                                .buttonStyle(.bordered)
                        }

                        HStack(spacing: 10) {
                            Button("开启迁出广播") {
                                store.toggleNearbyAdvertising()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(EasyChatTheme.primaryContainer(scheme))

                            Button("搜索附近设备") {
                                store.startNearbyScan()
                            }
                            .buttonStyle(.bordered)
                        }

                        Text("状态：\(store.nearbyStatusText)")
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.sage(scheme))

                        if !store.nearbyPeers.isEmpty {
                            ForEach(store.nearbyPeers) { peer in
                                HStack {
                                    Image(systemName: "laptopcomputer.and.iphone")
                                    Text(peer.name)
                                        .font(.caption.monospaced())
                                    Spacer()
                                }
                                .padding(8)
                                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                    .padding(18)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                    // `.ecbk` 加密备份包
                    VStack(alignment: .leading, spacing: 12) {
                        Label("加密备份包导出与导入 (.ecbk)", systemImage: "shippingbox.fill")
                            .font(.headline)
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("当前本机共有 \(store.vaultStats.conversationCount) 个会话 · \(formatByteSize(store.vaultStats.totalBytes))。")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))

                        SecureField("设置或输入备份加密口令", text: $passphrase)
                            .textFieldStyle(.plain)
                            .padding(12)
                            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                        HStack(spacing: 10) {
                            Button {
                                Task { await prepareExport() }
                            } label: {
                                Text("导出加密备份包")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .foregroundStyle(.white)
                                    .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(passphrase.isEmpty)

                            Button {
                                showImporter = true
                            } label: {
                                Text("导入并恢复")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                    .background(EasyChatTheme.surface(scheme), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(passphrase.isEmpty)
                        }

                        if let feedbackText {
                            Text(feedbackText)
                                .font(.caption)
                                .foregroundStyle(EasyChatTheme.sage(scheme))
                        }
                    }
                    .padding(18)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDismissToolbar()
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("记录导出与迁移")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result else { return }
            pendingImport = url
            confirmRestore = true
        }
        .alert("确认替换本机数据？", isPresented: $confirmRestore, presenting: pendingImport) { url in
            Button("取消", role: .cancel) {}
            Button("替换并恢复", role: .destructive) { Task { await handleImport(url: url) } }
        } message: { _ in
            Text("恢复会替换本机身份、联系人、消息和附件。请使用最新备份，先停止旧设备上的轻聊，之后只在本机使用此身份。")
        }
    }

    private func prepareExport() async {
        do {
            let data = try await store.exportEncryptedBackup(passphrase: passphrase)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let name = "EasyChat-\(formatter.string(from: Date())).ecbk"
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dst = docs.appendingPathComponent(name)
            try data.write(to: dst, options: .atomic)
            exportURL = dst
            feedbackText = "已导出加密备份：\(dst.lastPathComponent)（\(formatByteSize(Int64(data.count)))）"
        } catch VaultError.operationsInProgress {
            feedbackText = "正在同步消息或传输附件，请稍后重试。"
        } catch {
            feedbackText = "导出失败：\(error.localizedDescription)"
        }
    }

    private func handleImport(url: URL) async {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            try await store.importEncryptedBackup(data: data, passphrase: passphrase)
            feedbackText = "恢复成功"
        } catch VaultError.operationsInProgress {
            feedbackText = "正在同步消息或传输附件，请稍后重试。"
        } catch {
            feedbackText = "导入失败（请确认口令正确且文件未被篡改）：\(error.localizedDescription)"
        }
    }
}
