import EasyChatDomain
import SwiftUI

/// Stitch「消息列表」（移动端主视图 & macOS 左栏自适应复用）。
public struct ChatListView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    var isDesktopSidebar: Bool = false
    var onSelectConversation: (ContactRecord) -> Void
    @FocusState private var isSearchFocused: Bool

    public init(
        store: AppStore,
        isDesktopSidebar: Bool = false,
        onSelectConversation: @escaping (ContactRecord) -> Void
    ) {
        self.store = store
        self.isDesktopSidebar = isDesktopSidebar
        self.onSelectConversation = onSelectConversation
    }

    private var hasSearchQuery: Bool {
        !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 顶栏（iOS 展示品牌 + 绿色存储胶囊 + 主题 + 新建；macOS 左栏简洁展示「本地会话」+ 新建）
            HStack(spacing: 8) {
                if isDesktopSidebar {
                    Text("本地会话")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    Spacer()
                    CircleIconButton(
                        systemImage: "square.and.pencil",
                        label: "添加联系人",
                        foreground: EasyChatTheme.primary(scheme)
                    ) {
                        store.activeSheet = .addContact
                    }
                } else {
                    Text("轻聊")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        .lineLimit(1)

                    Button {
                        store.activeSheet = .storageSettings
                    } label: {
                        LocalStatusPill(
                            "本机 \(formatByteSize(store.vaultStats.totalBytes))",
                            icon: "checkmark.shield.fill",
                            compact: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("本机存储与中转设置，当前占用 \(formatByteSize(store.vaultStats.totalBytes))")

                    Spacer(minLength: 4)

                    CircleIconButton(
                        systemImage: scheme == .dark ? "sun.max.fill" : "moon.fill",
                        label: scheme == .dark ? "切换浅色模式" : "切换深色模式"
                    ) {
                        store.toggleColorScheme(current: scheme)
                    }

                    CircleIconButton(
                        systemImage: "square.and.pencil",
                        label: "添加联系人",
                        foreground: EasyChatTheme.primary(scheme)
                    ) {
                        store.activeSheet = .addContact
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // 搜索胶囊（带一键清空按钮）
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .accessibilityHidden(true)

                TextField("搜索本地会话或消息…", text: $store.searchQuery)
                    .focused($isSearchFocused)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .onSubmit {
                        isSearchFocused = false
                        dismissKeyboard()
                    }

                if !store.searchQuery.isEmpty {
                    Button {
                        store.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .frame(minWidth: 28, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索内容")
                    .help("清除搜索")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
            .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            // iOS 中转状态与隐私说明条（对齐 Stitch Chats.html）
            if !isDesktopSidebar && !store.contacts.isEmpty && !hasSearchQuery {
                HStack(spacing: 8) {
                    Image(systemName: store.nodeStatus.isReachable ? "arrow.left.arrow.right" : "wifi.slash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(store.nodeStatus.isReachable ? EasyChatTheme.sage(scheme) : EasyChatTheme.textSecondary(scheme))
                    Text(store.nodeStatus.isReachable
                         ? "中转在线 · \(store.nodeStatus.latencyMs ?? 1) ms · 消息签收后服务端即销毁"
                         : "当前离线 · 仅浏览本机加密记录，联网后自动同步")
                        .font(.caption2)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            // 会话列表 / 空搜索态 / 无会话态
            if store.contacts.isEmpty {
                emptyConversationsView
            } else if store.filteredContacts.isEmpty {
                emptySearchResultsView
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(store.filteredContacts) { contact in
                            conversationRow(contact)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollDismissesKeyboard(.interactively)
            }

            // 底部状态条（对齐 Stitch：iOS 展示零留存+会话数+迁移入口；macOS 展示本机总占用+路径）
            Divider().overlay(EasyChatTheme.outline(scheme))
            if isDesktopSidebar {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Mac 本机总占用")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        Spacer()
                        Text(formatByteSize(store.vaultStats.totalBytes))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(EasyChatTheme.primary(scheme))
                    }
                    Text("路径：\(store.vaultStats.vaultPathDisplay)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(EasyChatTheme.surfaceLow(scheme))
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.sage(scheme))
                        .accessibilityHidden(true)
                    Text("云端零留存 · \(store.contacts.count) 个本地会话")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .lineLimit(1)
                    Spacer()
                    Button {
                        store.activeSheet = .backupMigration
                    } label: {
                        Label("导出与迁移", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(EasyChatTheme.primary(scheme))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(EasyChatTheme.surface(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("记录导出与换机迁移")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(EasyChatTheme.surfaceLow(scheme))
            }
        }
        .background(isDesktopSidebar ? EasyChatTheme.surfaceLow(scheme) : EasyChatTheme.background(scheme))
        .onChange(of: store.searchFocusTrigger) { _, _ in
            isSearchFocused = true
        }
        #if os(iOS)
        .contentShape(Rectangle())
        .onTapGesture {
            isSearchFocused = false
            dismissKeyboard()
        }
        #endif
        .keyboardDismissToolbar()
    }

    private func conversationRow(_ contact: ContactRecord) -> some View {
        let isSelected = (store.selectedConversationID == contact.mailboxID)
        let last = store.lastMessage(for: contact)
        return Button {
            isSearchFocused = false
            dismissKeyboard()
            onSelectConversation(contact)
        } label: {
            HStack(spacing: 12) {
                AvatarBadge(name: contact.displayName, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(contact.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if let last {
                            Text(EasyChatTimeFormat.listTimestamp(last.createdAt))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                .fixedSize()
                        }
                    }
                    HStack(spacing: 6) {
                        Text(last?.content.previewText ?? "已完成加密配对 · 开始对话")
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if contact.unreadCount > 0 {
                            Text("\(contact.unreadCount)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(EasyChatTheme.brandTerracotta(scheme), in: Capsule())
                        } else if let last {
                            Image(systemName: last.state == .failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(last.state == .failed ? EasyChatTheme.danger(scheme) : EasyChatTheme.sage(scheme))
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                isSelected ? EasyChatTheme.surfaceHigh(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 14)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(contact.displayName)，\(last?.content.previewText ?? "已完成加密配对")\(contact.unreadCount > 0 ? "，\(contact.unreadCount) 条未读" : "")")
    }

    private var emptyConversationsView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "lock.bubble.fill")
                .font(.system(size: 40))
                .foregroundStyle(EasyChatTheme.brandTerracotta(scheme).opacity(0.75))
            Text("尚无本地加密会话")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Text("通过一次性连接码配对联系人，或先加载本地演示对话体验界面。")
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 10) {
                Button {
                    store.activeSheet = .addContact
                } label: {
                    Label("添加联系人", systemImage: "person.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                        .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Task { await store.seedLocalPreviewConversationsIfRequested() }
                } label: {
                    Text("填充演示")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        .background(EasyChatTheme.surface(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var emptySearchResultsView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 34))
                .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.6))
            Text("未找到匹配的本地会话")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Text("未找到包含「\(store.searchQuery)」的联系人或最新消息。")
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button {
                store.searchQuery = ""
            } label: {
                Label("清除搜索", systemImage: "xmark.circle")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .foregroundStyle(EasyChatTheme.primary(scheme))
                    .background(EasyChatTheme.surface(scheme), in: Capsule())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
