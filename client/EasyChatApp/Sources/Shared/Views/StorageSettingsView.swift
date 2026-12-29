import EasyChatDomain
import SwiftUI

/// Stitch「本机存储与中转设置」视图（分段占比条、单聊快捷清理、多选批量删除、一键清全部媒体缓存、中转测速与 TLS 固定）。
public struct StorageSettingsView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    var embedded: Bool = false

    @State private var selectedCategory: StorageCategory = .all
    @State private var selectedIDs: Set<String> = []
    @State private var showConfirmBatchDelete = false
    @State private var singlePurgeTarget: ConversationStorageUsage?
    @State private var showConfirmPurgeAllMedia = false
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
                            ToolbarItem(placement: .automatic) {
                                LocalStatusPill("云端 0 B", compact: true)
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 540, minHeight: 620)
                #endif
            }
        }
        .onAppear {
            urlDraft = store.serverURLInput
            pinDraft = store.pinnedCertSHA256Input
        }
        .alert("确认批量永久删除本机文件？", isPresented: $showConfirmBatchDelete) {
            Button("取消", role: .cancel) {}
            Button("确认永久删除", role: .destructive) {
                let ids = selectedIDs
                selectedIDs.removeAll()
                Task { await store.purgeStorage(conversationIDs: ids, category: selectedCategory) }
            }
        } message: {
            Text("已选 \(selectedIDs.count) 位联系人的「\(selectedCategory.displayName)」本地缓存（共 \(formatByteSize(selectedBytes))）。仅从本机加密库彻底移除，服务端无任何副本，删除后无法恢复。")
        }
        .alert("清理单聊本地缓存？", isPresented: Binding(
            get: { singlePurgeTarget != nil },
            set: { if !$0 { singlePurgeTarget = nil } }
        ), presenting: singlePurgeTarget) { target in
            Button("取消", role: .cancel) { singlePurgeTarget = nil }
            Button("确认清理", role: .destructive) {
                let id = target.id
                singlePurgeTarget = nil
                selectedIDs.remove(id)
                Task { await store.purgeStorage(conversationIDs: [id], category: selectedCategory) }
            }
        } message: { target in
            Text("将永久删除与「\(target.displayName)」的「\(selectedCategory.displayName)」本地缓存（\(formatByteSize(target.bytes(for: selectedCategory)))）。服务端无副本，删除后无法恢复。")
        }
        .alert("一键清理全部本地媒体缓存？", isPresented: $showConfirmPurgeAllMedia) {
            Button("取消", role: .cancel) {}
            Button("确认清理媒体缓存", role: .destructive) {
                selectedIDs.removeAll()
                Task { await store.purgeAllMediaCache() }
            }
        } message: {
            Text("将清除本机全部图片、视频、语音与文档缓存（共 \(formatByteSize(totalMediaBytes))），保留所有纯文本聊天记录与联系人。删除后无法恢复。")
        }
    }

    // MARK: - 统计计算

    private var selectedBytes: Int64 {
        store.vaultStats.usages
            .filter { selectedIDs.contains($0.id) }
            .reduce(0) { $0 + $1.bytes(for: selectedCategory) }
    }

    private var totalVisualMediaBytes: Int64 {
        store.vaultStats.usages.reduce(0) { $0 + $1.imageBytes + $1.videoBytes }
    }

    private var totalAudioBytes: Int64 {
        store.vaultStats.usages.reduce(0) { $0 + $1.audioBytes }
    }

    private var totalDocAndTextBytes: Int64 {
        store.vaultStats.usages.reduce(0) { $0 + $1.documentBytes + $1.messageBytes }
    }

    private var totalMediaBytes: Int64 {
        store.vaultStats.usages.reduce(0) { $0 + $1.imageBytes + $1.videoBytes + $1.audioBytes + $1.documentBytes }
    }

    // MARK: - 主体内容

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if embedded {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本机存储与中转设置")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("管理当前单聊缓存及服务端瞬时中转规则。")
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                    .padding(.bottom, 2)
                }

                relayNodeCard
                storageBreakdownCard
                perConversationCleanupCard
                bottomActionsSection
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .keyboardDismissToolbar()
        .background(EasyChatTheme.background(scheme))
    }

    // MARK: - 中转节点卡片

    private var relayNodeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("中转节点详情", systemImage: "arrow.left.arrow.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
                Text(store.nodeStatus.isReachable
                     ? "\(store.nodeStatus.latencyMs ?? 1) ms"
                     : "未连接")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(store.nodeStatus.isReachable ? EasyChatTheme.sage(scheme) : EasyChatTheme.danger(scheme))
            }

            // 双格摘要（对齐 Stitch LocalStorageMobile）
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("中转状态")
                        .font(.caption2)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    Text(store.nodeStatus.isReachable ? "在线 · 瞬时转发" : "离线 · 仅本机")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 3) {
                    Text("服务端消息留存")
                        .font(.caption2)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    Text("0 B · 签收即销毁")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(EasyChatTheme.sage(scheme))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 10))
            }

            HStack(spacing: 8) {
                TextField("https://relay.example.com", text: $urlDraft)
                    .textFieldStyle(.plain)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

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
                                .tint(EasyChatTheme.onPrimaryContainer(scheme))
                        } else {
                            Text("检测")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .frame(minWidth: 38)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                    .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isChecking)
                .accessibilityLabel("检测并保存中转节点配置")
            }

            TextField("TLS 证书固定 SHA-256 指纹（自签名 HTTPS/WSS 必填）", text: $pinDraft)
                .textFieldStyle(.plain)
                .font(.caption2.monospaced())
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

            let cleanedPin = pinDraft.lowercased().filter { !$0.isWhitespace && $0 != ":" }
            let isPinValid = cleanedPin.count == 64 && cleanedPin.allSatisfy { $0.isHexDigit }
            if !cleanedPin.isEmpty {
                Text("指纹长度：\(cleanedPin.count) / 64 位\(isPinValid ? " · 格式有效" : "（需为 64 位十六进制）")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isPinValid ? EasyChatTheme.sage(scheme) : EasyChatTheme.danger(scheme))
            }

            if !store.nodeStatus.isReachable, let err = store.nodeStatus.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(EasyChatTheme.danger(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("R2 桶：\(store.nodeStatus.r2Bucket) · 切片 10 MB · 视频 ≤ 200 MB / 非视频 ≤ 50 MB · 最长暂存 48h")
                .font(.caption2)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
        }
        .padding(14)
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
    }

    // MARK: - 本机加密存储占用分段条卡片

    private var storageBreakdownCard: some View {
        let sum = max(1, totalVisualMediaBytes + totalAudioBytes + totalDocAndTextBytes)
        let visualRatio = CGFloat(totalVisualMediaBytes) / CGFloat(sum)
        let audioRatio = CGFloat(totalAudioBytes) / CGFloat(sum)
        let docRatio = CGFloat(totalDocAndTextBytes) / CGFloat(sum)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("本机加密存储占用")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
                Text(formatByteSize(store.vaultStats.totalBytes))
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(EasyChatTheme.primary(scheme))
            }

            // 分段占比条（赤陶=图/视频，鼠尾草=语音，靛蓝=文档/文本）
            GeometryReader { geo in
                let w = geo.size.width
                HStack(spacing: 2) {
                    if totalVisualMediaBytes + totalAudioBytes + totalDocAndTextBytes == 0 {
                        Capsule()
                            .fill(EasyChatTheme.surfaceHigh(scheme))
                            .frame(width: w)
                    } else {
                        if visualRatio > 0 {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(EasyChatTheme.brandTerracotta(scheme))
                                .frame(width: max(6, w * visualRatio))
                        }
                        if audioRatio > 0 {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(EasyChatTheme.sage(scheme))
                                .frame(width: max(6, w * audioRatio))
                        }
                        if docRatio > 0 {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(EasyChatTheme.tertiary(scheme))
                                .frame(width: max(6, w * docRatio))
                        }
                    }
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())

            // 图例
            HStack(spacing: 12) {
                legendDot(color: EasyChatTheme.brandTerracotta(scheme), title: "图/视频 \(formatByteSize(totalVisualMediaBytes))")
                legendDot(color: EasyChatTheme.sage(scheme), title: "语音 \(formatByteSize(totalAudioBytes))")
                legendDot(color: EasyChatTheme.tertiary(scheme), title: "文档/文本 \(formatByteSize(totalDocAndTextBytes))")
            }

            if store.vaultStats.totalBytes > totalVisualMediaBytes + totalAudioBytes + totalDocAndTextBytes {
                Text("总占用含本地加密索引与 Signal 密钥状态")
                    .font(.caption2)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.85))
            }

            Text("路径：\(store.vaultStats.vaultPathDisplay)")
                .font(.caption2.monospaced())
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(14)
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
    }

    private func legendDot(color: Color, title: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .lineLimit(1)
        }
    }

    // MARK: - 单聊本地缓存清理卡片

    private var perConversationCleanupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("单聊本地缓存清理")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
                if !embedded && !selectedIDs.isEmpty {
                    batchDeletePill
                }
            }

            if embedded && !selectedIDs.isEmpty {
                HStack {
                    batchDeletePill
                    Spacer()
                    Button("取消全选") {
                        selectedIDs.removeAll()
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .buttonStyle(.plain)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(StorageCategory.allCases) { cat in
                        let active = (selectedCategory == cat)
                        Button {
                            selectedCategory = cat
                        } label: {
                            Text(cat.displayName)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .foregroundStyle(active ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textSecondary(scheme))
                                .background(
                                    active ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }

            if store.vaultStats.usages.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "internaldrive")
                        .font(.title3)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.6))
                    Text("本机暂无单聊缓存记录")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            } else {
                VStack(spacing: 8) {
                    ForEach(store.vaultStats.usages) { usage in
                        conversationUsageRow(usage)
                    }
                }
            }
        }
        .padding(14)
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
    }

    private var batchDeletePill: some View {
        Button {
            showConfirmBatchDelete = true
        } label: {
            Label(
                "批量删除 (\(selectedIDs.count) · \(formatByteSize(selectedBytes)))",
                systemImage: "trash"
            )
            .font(.caption2.weight(.semibold).monospacedDigit())
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(EasyChatTheme.onDangerContainer(scheme))
            .background(EasyChatTheme.dangerContainer(scheme), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func conversationUsageRow(_ usage: ConversationStorageUsage) -> some View {
        let checked = selectedIDs.contains(usage.id)
        let bytes = usage.bytes(for: selectedCategory)
        let isCurrent = (store.selectedConversationID == usage.id)

        return HStack(spacing: 10) {
            Button {
                if checked {
                    selectedIDs.remove(usage.id)
                } else {
                    selectedIDs.insert(usage.id)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(checked ? EasyChatTheme.brandTerracotta(scheme) : EasyChatTheme.textSecondary(scheme))
                    if !embedded {
                        AvatarBadge(name: usage.displayName, size: 34)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isCurrent ? "\(usage.displayName)（当前会话）" : usage.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("\(formatByteSize(bytes)) · \(usage.summaryText)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("选择 \(usage.displayName)，当前分类占用 \(formatByteSize(bytes))")
            .accessibilityValue(checked ? "已选中" : "未选中")

            Button {
                singlePurgeTarget = usage
            } label: {
                Text("清理")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(bytes > 0 ? EasyChatTheme.textPrimary(scheme) : EasyChatTheme.textSecondary(scheme).opacity(0.5))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(EasyChatTheme.surface(scheme), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(bytes <= 0)
            .accessibilityLabel("清理 \(usage.displayName) 的\(selectedCategory.displayName)缓存")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - 底部快捷入口（对齐 Stitch LocalStorageMobile & RelayNoteDesktop）

    private var bottomActionsSection: some View {
        VStack(spacing: 10) {
            Button {
                store.activeSheet = .backupMigration
            } label: {
                Label("导出记录与换机迁移", systemImage: "externaldrive.badge.timemachine")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .background(EasyChatTheme.surface(scheme), in: Capsule())
                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                showConfirmPurgeAllMedia = true
            } label: {
                Label("清理全部本地媒体缓存", systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .foregroundStyle(totalMediaBytes > 0 ? EasyChatTheme.onDangerContainer(scheme) : EasyChatTheme.textSecondary(scheme).opacity(0.6))
                    .background(
                        totalMediaBytes > 0 ? EasyChatTheme.dangerContainer(scheme) : EasyChatTheme.surface(scheme),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .disabled(totalMediaBytes <= 0)
        }
    }
}
