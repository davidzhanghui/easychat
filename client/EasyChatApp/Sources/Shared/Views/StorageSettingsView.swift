import EasyChatDomain
import SwiftUI

/// Stitch「本机存储与中转设置」视图（支持按类型筛选、多选批量永久删除二次确认、中转节点测速）。
public struct StorageSettingsView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    var embedded: Bool = false

    @State private var selectedCategory: StorageCategory = .all
    @State private var selectedIDs: Set<String> = []
    @State private var showConfirmDelete = false
    @State private var urlDraft: String = ""
    @State private var pinDraft: String = ""
    @State private var isChecking = false

    public init(store: AppStore, embedded: Bool = false) {
        self.store = store
        self.embedded = embedded
    }

    public var body: some View {
        Group {
            if embedded {
                content
            } else {
                NavigationStack {
                    content
                        .navigationTitle("本机存储与中转设置")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { dismiss() }
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 500, minHeight: 560)
                #endif
            }
        }
        .onAppear {
            urlDraft = store.serverURLInput
            pinDraft = store.pinnedCertSHA256Input
        }
        .alert("确认批量永久删除本机文件？", isPresented: $showConfirmDelete) {
            Button("取消", role: .cancel) {}
            Button("确认永久删除", role: .destructive) {
                let ids = selectedIDs
                selectedIDs.removeAll()
                Task { await store.purgeStorage(conversationIDs: ids, category: selectedCategory) }
            }
        } message: {
            Text("已选 \(selectedIDs.count) 位联系人的「\(selectedCategory.displayName)」本地缓存（共 \(formatByteSize(selectedBytes))）。仅从本机加密库彻底移除，服务端无任何副本，删除后无法恢复。")
        }
    }

    private var selectedBytes: Int64 {
        store.vaultStats.usages
            .filter { selectedIDs.contains($0.id) }
            .reduce(0) { $0 + $1.bytes(for: selectedCategory) }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 顶部汇总卡片
                VStack(alignment: .leading, spacing: 10) {
                    LocalStatusPill("云端 0 B · 签收即销毁")
                    HStack(alignment: .firstTextBaseline) {
                        Text(formatByteSize(store.vaultStats.totalBytes))
                            .font(.title2.weight(.bold).monospacedDigit())
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("本机加密库")
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        Spacer()
                        Button {
                            store.activeSheet = .backupMigration
                        } label: {
                            Label("导出与换机", systemImage: "externaldrive.badge.timemachine")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(EasyChatTheme.primary(scheme))
                        }
                        .buttonStyle(.plain)
                    }
                    Text(store.vaultStats.vaultPathDisplay)
                        .font(.caption2.monospaced())
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .lineLimit(1)
                }
                .padding(14)
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                // 中转节点设置
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("中转节点")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Spacer()
                        Text(store.nodeStatus.isReachable
                             ? "在线 · \(store.nodeStatus.latencyMs ?? 1) ms"
                             : "未连接")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(store.nodeStatus.isReachable ? EasyChatTheme.sage(scheme) : EasyChatTheme.danger(scheme))
                    }
                    HStack(spacing: 8) {
                        TextField("https://relay.example.com", text: $urlDraft)
                            .textFieldStyle(.plain)
                            .font(.caption.monospaced())
                            .padding(8)
                            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 8))
                        Button {
                            guard !isChecking else { return }
                            isChecking = true
                            Task {
                                await store.updateServerURL(urlDraft, pinnedCertSHA256: pinDraft)
                                isChecking = false
                            }
                        } label: {
                            Group {
                                if isChecking {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                } else {
                                    Text("检测")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .frame(minWidth: 36)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .foregroundStyle(.white)
                            .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isChecking)
                    }
                    TextField("TLS 证书固定 SHA-256 指纹（无域名自签名 HTTPS/WSS 必填）", text: $pinDraft)
                        .textFieldStyle(.plain)
                        .font(.caption2.monospaced())
                        .padding(8)
                        .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 8))
                    let cleanedPin = pinDraft.lowercased().filter { !$0.isWhitespace && $0 != ":" }
                    let isPinValid = cleanedPin.count == 64 && cleanedPin.allSatisfy { $0.isHexDigit }
                    if !cleanedPin.isEmpty {
                        Text("指纹长度：\(cleanedPin.count) / 64 位\(isPinValid ? "" : "（需为 64 位十六进制）")")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(isPinValid ? EasyChatTheme.sage(scheme) : EasyChatTheme.danger(scheme))
                    }
                    if !store.nodeStatus.isReachable, let err = store.nodeStatus.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.danger(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Cloudflare R2 桶：\(store.nodeStatus.r2Bucket) · 切片 10 MB · 视频 ≤ 200 MB / 非视频 ≤ 50 MB · 最长暂存 48h")
                        .font(.caption2)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
                .padding(14)
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                // 类型筛选与批量删除
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("按类型筛选与批量清理")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Spacer()
                        if !selectedIDs.isEmpty {
                            Button {
                                showConfirmDelete = true
                            } label: {
                                Label("批量删除 (\(selectedIDs.count) · \(formatByteSize(selectedBytes)))", systemImage: "trash")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .foregroundStyle(EasyChatTheme.danger(scheme))
                                    .background(EasyChatTheme.dangerContainer(scheme), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(StorageCategory.allCases) { cat in
                                Button {
                                    selectedCategory = cat
                                } label: {
                                    Text(cat.displayName)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .foregroundStyle(selectedCategory == cat ? .white : EasyChatTheme.textSecondary(scheme))
                                        .background(
                                            selectedCategory == cat
                                                ? EasyChatTheme.primaryContainer(scheme)
                                                : EasyChatTheme.surface(scheme),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    ForEach(store.vaultStats.usages) { usage in
                        let checked = selectedIDs.contains(usage.id)
                        HStack(spacing: 10) {
                            Button {
                                if checked {
                                    selectedIDs.remove(usage.id)
                                } else {
                                    selectedIDs.insert(usage.id)
                                }
                            } label: {
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.textSecondary(scheme))
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(usage.displayName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                Text(usage.summaryText)
                                    .font(.caption2)
                                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            }
                            Spacer()
                            Text(formatByteSize(usage.bytes(for: selectedCategory)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }
                        .padding(.vertical, 6)
                    }
                }
                .padding(14)
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .keyboardDismissToolbar()
        .background(EasyChatTheme.background(scheme))
    }
}
