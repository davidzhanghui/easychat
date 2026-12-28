import EasyChatDomain
import EasyChatStorage
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

/// Stitch「记录导出与迁移」视图（本机总览 + 局域网近场换机 + `.ecbk` 口令加密备份导出/分享/导入）。
public struct BackupMigrationView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @State private var passphrase: String = ""
    @State private var exportedFileURL: URL?
    @State private var showImporter = false
    @State private var pendingImport: URL?
    @State private var confirmRestore = false
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var feedbackText: String?
    @State private var feedbackIsError = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 本机全部聊天记录汇总卡（对齐 Stitch BackupMigrationMobile）
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("本机全部聊天记录")
                                .font(.headline)
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            Text("\(store.vaultStats.conversationCount) 个会话 · \(store.vaultStats.messageCount) 条记录 · 含文本、媒体与文档")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }
                        Spacer()
                        Text(formatByteSize(store.vaultStats.totalBytes))
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(EasyChatTheme.primary(scheme))
                    }
                    .padding(16)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                    // 局域网近场换机迁移
                    VStack(alignment: .leading, spacing: 12) {
                        Label("局域网近场换机迁移", systemImage: "wifi")
                            .font(.headline)
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("新旧设备连接同一 Wi-Fi，输入配对码即可点对点加密传输，全程不经过中转服务器。")
                            .font(.caption)
                            .lineSpacing(2)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))

                        HStack {
                            Text("本机迁出配对码")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            Spacer()
                            Text(store.localMigrationCode)
                                .font(.callout.weight(.bold).monospaced())
                                .foregroundStyle(EasyChatTheme.primary(scheme))
                                .textSelection(.enabled)
                            Button {
                                store.refreshMigrationCode()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                                    .padding(6)
                                    .background(EasyChatTheme.surface(scheme), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("更换迁出配对码")
                            .help("更换迁出配对码")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                        .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                        HStack(spacing: 10) {
                            Button {
                                store.toggleNearbyAdvertising()
                            } label: {
                                Label(
                                    store.isNearbyAdvertising ? "停止迁出广播" : "开启迁出广播",
                                    systemImage: store.isNearbyAdvertising ? "stop.circle.fill" : "dot.radiowaves.left.and.right"
                                )
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .foregroundStyle(
                                    store.isNearbyAdvertising
                                        ? EasyChatTheme.onDangerContainer(scheme)
                                        : EasyChatTheme.onPrimaryContainer(scheme)
                                )
                                .background(
                                    store.isNearbyAdvertising
                                        ? EasyChatTheme.dangerContainer(scheme)
                                        : EasyChatTheme.primaryContainer(scheme),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.startNearbyScan()
                            } label: {
                                Label("搜索附近设备", systemImage: "magnifyingglass")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                    .background(EasyChatTheme.surface(scheme), in: Capsule())
                                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }

                        HStack(spacing: 6) {
                            Circle()
                                .fill(store.isNearbyAdvertising ? EasyChatTheme.sage(scheme) : EasyChatTheme.textSecondary(scheme).opacity(0.45))
                                .frame(width: 7, height: 7)
                            Text("状态：\(store.nearbyStatusText)")
                                .font(.caption2)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }

                        if !store.nearbyPeers.isEmpty {
                            VStack(spacing: 6) {
                                ForEach(store.nearbyPeers) { peer in
                                    HStack(spacing: 8) {
                                        Image(systemName: "laptopcomputer.and.iphone")
                                            .foregroundStyle(EasyChatTheme.primary(scheme))
                                        Text(peer.name)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                        Spacer()
                                    }
                                    .padding(10)
                                    .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 10))
                                }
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

                        VStack(alignment: .leading, spacing: 5) {
                            Text("设置或输入备份加密口令")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            SecureField("建议至少 6 位字符（导入时输入原备份口令）", text: $passphrase)
                                .textFieldStyle(.plain)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                                .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                        }

                        VStack(spacing: 10) {
                            Button {
                                Task { await prepareExport() }
                            } label: {
                                HStack(spacing: 6) {
                                    if isExporting {
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(EasyChatTheme.onPrimaryContainer(scheme))
                                    }
                                    Text(isExporting ? "正在加密打包…" : "生成本机加密备份包 (.ecbk)")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .foregroundStyle(passphrase.isEmpty ? EasyChatTheme.textSecondary(scheme) : EasyChatTheme.onPrimaryContainer(scheme))
                                .background(
                                    passphrase.isEmpty ? EasyChatTheme.surfaceHigh(scheme) : EasyChatTheme.primaryContainer(scheme),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(passphrase.isEmpty || isExporting || isImporting)

                            Button {
                                showImporter = true
                            } label: {
                                HStack(spacing: 6) {
                                    if isImporting {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    Text(isImporting ? "正在解密恢复…" : "从文件导入并恢复记录")
                                        .font(.subheadline.weight(.medium))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .foregroundStyle(passphrase.isEmpty ? EasyChatTheme.textSecondary(scheme).opacity(0.6) : EasyChatTheme.textPrimary(scheme))
                                .background(EasyChatTheme.surface(scheme), in: Capsule())
                                .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(passphrase.isEmpty || isExporting || isImporting)
                        }

                        if let exportedFileURL {
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundStyle(EasyChatTheme.sage(scheme))
                                Text(exportedFileURL.lastPathComponent)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                #if os(macOS)
                                Button("在 Finder 显示") {
                                    NSWorkspace.shared.activateFileViewerSelecting([exportedFileURL])
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(EasyChatTheme.primary(scheme))
                                .buttonStyle(.plain)
                                #else
                                ShareLink(item: exportedFileURL) {
                                    Label("分享/保存", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(EasyChatTheme.primary(scheme))
                                }
                                #endif
                            }
                            .padding(10)
                            .background(EasyChatTheme.sageContainer(scheme).opacity(scheme == .dark ? 0.35 : 0.45), in: RoundedRectangle(cornerRadius: 10))
                        }

                        if let feedbackText {
                            Text(feedbackText)
                                .font(.caption)
                                .foregroundStyle(feedbackIsError ? EasyChatTheme.danger(scheme) : EasyChatTheme.sage(scheme))
                                .fixedSize(horizontal: false, vertical: true)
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
                ToolbarItem(placement: .automatic) {
                    LocalStatusPill("不经云端", icon: "wifi", compact: true)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 580)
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
        isExporting = true
        feedbackText = nil
        feedbackIsError = false
        defer { isExporting = false }
        do {
            let data = try await store.exportEncryptedBackup(passphrase: passphrase)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let name = "EasyChat-\(formatter.string(from: Date())).ecbk"

            #if os(macOS)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name
            panel.canCreateDirectories = true
            panel.prompt = "导出备份"
            guard panel.runModal() == .OK, let dst = panel.url else {
                return
            }
            try data.write(to: dst, options: .atomic)
            exportedFileURL = dst
            feedbackText = "已导出加密备份：\(dst.lastPathComponent)（\(formatByteSize(Int64(data.count)))）"
            #else
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dst = docs.appendingPathComponent(name)
            try data.write(to: dst, options: .atomic)
            exportedFileURL = dst
            feedbackText = "已生成加密备份（\(formatByteSize(Int64(data.count)))），可点上方「分享/保存」存至文件或隔空投送。"
            #endif
        } catch VaultError.operationsInProgress {
            feedbackIsError = true
            feedbackText = "正在同步消息或传输附件，请稍后重试。"
        } catch {
            feedbackIsError = true
            feedbackText = "导出失败：\(error.localizedDescription)"
        }
    }

    private func handleImport(url: URL) async {
        isImporting = true
        feedbackText = nil
        feedbackIsError = false
        defer { isImporting = false }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            try await store.importEncryptedBackup(data: data, passphrase: passphrase)
            feedbackText = "恢复成功，本机记录已同步更新。"
        } catch VaultError.operationsInProgress {
            feedbackIsError = true
            feedbackText = "正在同步消息或传输附件，请稍后重试。"
        } catch {
            feedbackIsError = true
            feedbackText = "导入失败（请确认口令正确且文件未被篡改）：\(error.localizedDescription)"
        }
    }
}
